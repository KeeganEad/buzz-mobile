part of '../adaptive_conversation_pane.dart';

/// Tracks whether a sheet, viewer or other page covers the conversation, so
/// controls drawn over the pane, like a phone tab bar, can step aside.
class _DetailCoverObserver extends NavigatorObserver {
  ValueNotifier<bool>? covered, pushed;
  final _routes = <Route<dynamic>>[];

  static bool _covers(Route<dynamic> route) =>
      route.settings is! Page && route is! ConversationPageRoute;

  void _sync() {
    covered?.value = _routes.isNotEmpty && _covers(_routes.last);
    // The placeholder and selected chat are both declarative pages.
    // Threads keep the conversation controls but own the Back gesture.
    // Navigator can replace its pages while the parent split is building.
    scheduleMicrotask(() {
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
