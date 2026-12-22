part of '../home_page.dart';

/// An action Home checks before it disturbs a pane that may hold unsent work.
sealed class _Intent {
  const _Intent();
}

/// Choosing another tab.
final class _LeaveFor extends _Intent {
  const _LeaveFor(this.tab);

  final MobileTab tab;
}

/// Covering the workspace with a page or sheet, such as Search, Settings,
/// New or a page from the community menu.
final class _Cover extends _Intent {
  const _Cover();
}

/// Showing conversation [id] in [pane], or closing its conversation when
/// [id] is null. [replace] rebuilds the conversation even when it is
/// already shown.
final class _Show extends _Intent {
  const _Show(this.pane, this.id, {this.replace = false});

  final ConversationPaneController pane;
  final String? id;
  final bool replace;
}

/// Switching community, which replaces both panes.
final class _SwitchCommunity extends _Intent {
  const _SwitchCommunity();
}

/// What an intent does to one pane's conversation.
enum _Loss { none, hidden, closed }

/// The one gate for anything that would disturb a pane holding unsent work,
/// shown or hidden: leaving a tab, covering the workspace, showing another
/// conversation in a pane and switching community. Hiding or covering a chat
/// ends a voice note being recorded; closing it, as replacing its
/// conversation does, also drops staged attachments and a
/// sheet holding work over it, such as a message edit. Returns
/// whether [intent] may go ahead, and otherwise says why.
bool _mayDisturb(
  BuildContext context,
  _Intent intent, {
  required ConversationPaneController messages,
  required ConversationPaneController activity,
  required ConversationPaneController search,
  required MobileTab currentTab,
  required bool Function(MobileTab tab) hidesMessagesChat,
}) {
  _Loss lossIn(ConversationPaneController pane) => switch (intent) {
    _Cover() => _Loss.hidden,
    _SwitchCommunity() => _Loss.closed,
    _Show(pane: final target, :final id, :final replace) =>
      target == pane && (replace || id != pane.selectedId)
          ? _Loss.closed
          : _Loss.none,
    _LeaveFor(:final tab) when tab == currentTab => _Loss.none,
    _LeaveFor(:final tab) when pane == messages =>
      hidesMessagesChat(tab) ? _Loss.hidden : _Loss.none,
    // Activity keeps its chat as Messages does, so leaving only hides it.
    _LeaveFor() when pane == search =>
      currentTab == MobileTab.search ? _Loss.closed : _Loss.none,
    _LeaveFor() => currentTab == MobileTab.activity ? _Loss.hidden : _Loss.none,
  };
  for (final pane in [messages, activity, search]) {
    final lost = switch (lossIn(pane)) {
      _Loss.none => false,
      _Loss.hidden => pane.losesWorkWhenHidden,
      _Loss.closed => pane.holdsWork,
    };
    if (!lost) continue;
    ScaffoldMessenger.maybeOf(context)?.showFeedbackSnackBar(
      SnackBar(
        content: Text(
          pane.losesWorkWhenHidden
              ? voiceNoteHeldNotice
              : pane.holdsWorkInSheet
              ? 'Finish or close what’s open first'
              : 'Send or remove your attachments first',
        ),
      ),
      kind: ToastKind.error,
    );
    return false;
  }
  return true;
}

ConversationPaneController _useConversationPane(List<Object?> keys) {
  final pane = useMemoized(ConversationPaneController.new, keys);
  useEffect(() => pane.dispose, [pane]);
  return useListenable(pane);
}

// Dispose Home cards and all chat stacks together before the new relay
// can see their listeners. The Messages list owns the picker and stays up.
ValueNotifier<bool> _useCommunityHandoff(WidgetRef ref) {
  final retiring = useState(false);
  final context = useContext();
  useEffect(
    () => ref.read(communityTransitionProvider).beforeActivation(() async {
      retiring.value = true;
      // Hidden apps get no vsync. Ask Flutter for a warm-up frame so the
      // outgoing listeners still unmount before the relay changes. The
      // timer covers the app going into the background during the wait.
      final binding = WidgetsBinding.instance;
      final fallback = Timer(
        binding.framesEnabled ? const Duration(seconds: 1) : Duration.zero,
        binding.scheduleWarmUpFrame,
      );
      await binding.endOfFrame;
      fallback.cancel();
      if (context.mounted) retiring.value = false;
    }),
    const [],
  );
  return retiring;
}
