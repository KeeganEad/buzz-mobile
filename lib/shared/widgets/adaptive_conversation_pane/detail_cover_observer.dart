part of '../adaptive_conversation_pane.dart';

/// Tracks whether a sheet, viewer or other page covers the conversation, so
/// controls drawn over the pane, like a phone tab bar, can step aside.
class _DetailCoverObserver extends NavigatorObserver {
  ValueNotifier<bool>? covered, pushed;
  ValueNotifier<ConversationPageRoute<dynamic>?>? railRoute;
  final _routes = <Route<dynamic>>[];

  static bool _covers(Route<dynamic> route) =>
      route.settings is! Page && route is! ConversationPageRoute;

  void _sync() {
    covered?.value = _routes.isNotEmpty && _covers(_routes.last);
    // The placeholder and selected chat are both declarative pages.
    // Threads keep the conversation controls but own the Back gesture.
    // Navigator can replace its pages while the parent split is building.
    scheduleMicrotask(() {
      final top = _routes.lastOrNull;
      railRoute?.value = top is ConversationPageRoute ? top : null;
      pushed?.value = _routes.isNotEmpty && _routes.last.settings is! Page;
    });
  }

  @override
  void didPush(Route<dynamic> route, Route<dynamic>? previousRoute) {
    _routes.add(route);
    _sync();
  }

  @override
  void didPop(Route<dynamic> route, Route<dynamic>? previousRoute) {
    _routes.remove(route);
    // Controls return once a closing sheet has left, not over it.
    if (route is TransitionRoute) {
      unawaited(route.completed.then((_) => _sync()));
    } else {
      _sync();
    }
  }

  @override
  void didRemove(Route<dynamic> route, Route<dynamic>? previousRoute) {
    _routes.remove(route);
    _sync();
  }

  @override
  void didReplace({Route<dynamic>? newRoute, Route<dynamic>? oldRoute}) {
    final index = oldRoute == null ? -1 : _routes.indexOf(oldRoute);
    if (newRoute != null) {
      index < 0 ? _routes.add(newRoute) : _routes[index] = newRoute;
    } else if (index >= 0) {
      _routes.removeAt(index);
    }
    _sync();
  }
}

/// Keeps nested conversation headers and the fold rail from offering Back twice.
class ConversationRailBackScope extends InheritedWidget {
  const ConversationRailBackScope({
    required this.enabled,
    this.huddle,
    required super.child,
    super.key,
  });

  final bool enabled;
  final ValueNotifier<({String label, VoidCallback? onPressed})?>? huddle;

  // Only the frontmost detail route owns the rail action. Keep its callback
  // in the conversation context so sheets use the same navigator as before.
  static bool useHuddle(
    BuildContext context,
    String? label,
    VoidCallback? onPressed,
  ) {
    final scope = context
        .dependOnInheritedWidgetOfExactType<ConversationRailBackScope>();
    final slot = scope?.enabled == true ? scope?.huddle : null;
    final owner = slot == null
        ? null
        : context
              .getElementForInheritedWidgetOfExactType<
                ConversationRailBackScope
              >();
    final route = slot == null ? null : ModalRoute.of(context);
    final current =
        route?.isCurrent == true && ConversationPaneScope.isShownOf(context);
    final latest = useRef(onPressed)..value = onPressed;
    useEffect(() {
      if (slot == null || !current || label == null) return null;
      var active = true;
      final entry = (
        label: label,
        onPressed: onPressed == null
            ? null
            : () {
                if (active && route?.isCurrent == true) latest.value?.call();
              },
      );
      scheduleMicrotask(() {
        if (active) slot.value = entry;
      });
      return () {
        active = false;
        scheduleMicrotask(() {
          if (owner?.mounted == true && identical(slot.value, entry)) {
            slot.value = null;
          }
        });
      };
    }, [slot, route, current, label, onPressed != null]);
    return slot != null && route != null;
  }

  static bool enabledOf(BuildContext context) =>
      context
          .dependOnInheritedWidgetOfExactType<ConversationRailBackScope>()
          ?.enabled ??
      false;

  @override
  bool updateShouldNotify(ConversationRailBackScope oldWidget) =>
      enabled != oldWidget.enabled || huddle != oldWidget.huddle;
}
