import 'package:buzz/shared/widgets/adaptive_conversation_pane.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_hooks/flutter_hooks.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';

/// One request to place a message or open its thread on a mounted channel.
class ChannelMessageTarget {
  ChannelMessageTarget(this.messageId, this.threadRootId);

  final String messageId;
  final String? threadRootId;

  /// Whether the page has jumped to the message or pushed its thread.
  bool placed = false;
}

class OpenChannelRoute {
  const OpenChannelRoute(
    this.route,
    this.messageTarget,
    this.initialTarget,
    this.timelineHosted,
  );

  final Route<Object?> route;

  final ValueNotifier<ChannelMessageTarget?> messageTarget;

  /// The target the route was opened with, if any.
  final ChannelMessageTarget? initialTarget;

  /// Whether the page shows the channel's timeline and composer. A thread
  /// that takes over the page in place clears it: nothing is mounted to place
  /// a message, take a share or read the channel.
  final ValueNotifier<bool> timelineHosted;

  /// The newest target this page was asked to place.
  ChannelMessageTarget? get pendingTarget =>
      messageTarget.value ?? initialTarget;

  /// Whether [route] is the page [key] selects in a pane.
  bool isSelectedPage(LocalKey key) {
    final settings = route.settings;
    return settings is Page && settings.key == key;
  }
}

/// The routes currently showing each channel's page, newest last.
///
/// A share to a conversation that is already open goes to that page's
/// composer, so one composer owns the draft and its attachments. Opening a
/// conversation that is already open goes back to that page.
class OpenChannelRoutes {
  final _routes = <String, List<OpenChannelRoute>>{};
  final _reveals = Expando<void Function(String messageId)>();

  /// Asks the mounted timeline on [route] to reveal [messageId].
  void reveal(Route<Object?> route, String messageId) =>
      _reveals[route]?.call(messageId);

  /// A popped chat still has live listeners during its reverse animation,
  /// even though the page below already handles keyboard shortcuts.
  Future<void> waitForClosingChats(NavigatorState navigator) async {
    await Future.wait([
      for (final routes in _routes.values)
        for (final open in routes)
          if (open.route case TransitionRoute route
              when route.navigator == navigator && !route.isActive)
            route.completed,
    ]);
  }

  /// The newest route showing [channelId]'s timeline that is still on a
  /// navigator.
  OpenChannelRoute? latest(String channelId, {NavigatorState? shownOn}) {
    final routes = _routes[channelId];
    if (routes == null) return null;
    for (final open in routes.reversed) {
      if (open.route.isActive &&
          open.timelineHosted.value &&
          (shownOn == null || isOpenChannelShown(open.route, shownOn))) {
        return open;
      }
    }
    return null;
  }

  /// Whether [route] shows [channelId]'s timeline.
  bool showsTimeline(String channelId, Route<Object?>? route) =>
      _routes[channelId]?.any(
        (open) => open.route == route && open.timelineHosted.value,
      ) ??
      false;

  /// Whether the page [pageKey] selects shows [channelId]'s thread in place of
  /// its timeline.
  bool showsThreadInPlace(String channelId, LocalKey pageKey) =>
      _routes[channelId]?.any(
        (open) => open.isSelectedPage(pageKey) && !open.timelineHosted.value,
      ) ??
      false;

  VoidCallback _register(String channelId, OpenChannelRoute open) {
    final routes = _routes.putIfAbsent(channelId, () => [])..add(open);
    return () {
      routes.remove(open);
      if (routes.isEmpty) _routes.remove(channelId);
    };
  }
}

/// Whether [route] is what [top] shows: current on its own navigator and on
/// every navigator hosting it, up to [top].
bool isOpenChannelShown(Route<Object?> route, NavigatorState top) {
  Route<Object?>? shown = route;
  while (shown != null && shown.isCurrent) {
    final navigator = shown.navigator;
    if (navigator == top) return true;
    if (navigator == null) return false;
    // A pane hidden behind expanded Home keeps its routes current.
    if (!ConversationPaneScope.readActive(navigator.context)) return false;
    shown = ModalRoute.of(navigator.context);
  }
  return false;
}

final openChannelRoutesProvider = Provider<OpenChannelRoutes>(
  (ref) => OpenChannelRoutes(),
);

/// Records that this page's route shows [channelId] while it is mounted.
///
/// Returns the target delivered to the mounted page, and the target still to
/// be placed: that one, or else the route's own initial target. A page that
/// [registers] nothing gets neither.
({
  ChannelMessageTarget? messageTarget,
  ChannelMessageTarget? pendingTarget,
  ValueNotifier<bool> timelineHosted,
})
useOpenChannelRoute(
  WidgetRef ref,
  String channelId, {
  bool registers = true,
  String? initialMessageId,
  String? initialThreadRootId,
}) {
  final route = ModalRoute.of(useContext());
  final messageTarget = useValueNotifier<ChannelMessageTarget?>(null, [
    channelId,
    route,
  ]);
  final timelineHosted = useValueNotifier(true, [channelId, route]);
  final initialTarget = useMemoized(
    () => !registers || initialMessageId == null && initialThreadRootId == null
        ? null
        : ChannelMessageTarget(
            initialMessageId ?? initialThreadRootId!,
            initialThreadRootId,
          ),
    [channelId, route, registers, initialMessageId, initialThreadRootId],
  );
  useEffect(() {
    if (route == null || !registers) return null;
    return ref
        .read(openChannelRoutesProvider)
        ._register(
          channelId,
          OpenChannelRoute(route, messageTarget, initialTarget, timelineHosted),
        );
  }, [channelId, route, registers, initialTarget]);
  final listened = useValueListenable(messageTarget);
  final delivered = registers ? listened : null;
  return (
    messageTarget: delivered,
    pendingTarget: delivered ?? initialTarget,
    timelineHosted: timelineHosted,
  );
}

/// Lets a page above this one's route ask its timeline for a message, through
/// [OpenChannelRoutes.reveal].
void useOpenChannelReveal(
  WidgetRef ref,
  void Function(String messageId) reveal,
) {
  final route = ModalRoute.of(useContext());
  final latest = useRef(reveal)..value = reveal;
  useEffect(() {
    if (route == null) return null;
    final routes = ref.read(openChannelRoutesProvider);
    void forward(String messageId) => latest.value(messageId);
    routes._reveals[route] = forward;
    return () {
      if (routes._reveals[route] == forward) routes._reveals[route] = null;
    };
  }, [route]);
}
