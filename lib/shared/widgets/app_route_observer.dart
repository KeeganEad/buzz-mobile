import 'package:flutter/widgets.dart';

import 'bottom_up_page_route.dart';

/// Shared route lifecycle for native navigation and recording cleanup.
final appRouteObserver = AppRouteObserver();

/// Also reports reveals after the covering route has finished animating out.
class AppRouteObserver extends RouteObserver<ModalRoute<dynamic>> {
  /// Creates a navigator-owned bridge to the shared route subscriptions.
  /// Each nested navigator needs its own observer instance; Flutter observers
  /// cannot be attached to more than one navigator at a time.
  NavigatorObserver createNestedObserver() => _NestedAppRouteObserver(this);

  final _revealListeners = <ModalRoute<dynamic>, Set<VoidCallback>>{};
  final _navigationListeners = <VoidCallback>{};

  /// Registers [listener] for every page navigation: a [PageRoute] pushed,
  /// popped, replaced or removed on any observed navigator, or a Home tab
  /// change. Dialogs, menus and sheets aren't navigation away.
  void addNavigationListener(VoidCallback listener) =>
      _navigationListeners.add(listener);

  void removeNavigationListener(VoidCallback listener) =>
      _navigationListeners.remove(listener);

  void _notifyPage(Route<dynamic>? route, [Route<dynamic>? other]) {
    if (route is PageRoute || other is PageRoute) notifyNavigation();
  }

  /// Reports a navigation that isn't a route change, such as a tab change.
  void notifyNavigation() {
    for (final listener in List<VoidCallback>.of(_navigationListeners)) {
      if (_navigationListeners.contains(listener)) listener();
    }
  }

  @override
  void didPush(Route<dynamic> route, Route<dynamic>? previousRoute) {
    super.didPush(route, previousRoute);
    _notifyPage(route);
  }

  @override
  void didReplace({Route<dynamic>? newRoute, Route<dynamic>? oldRoute}) {
    super.didReplace(newRoute: newRoute, oldRoute: oldRoute);
    _notifyPage(newRoute, oldRoute);
  }

  @override
  void didRemove(Route<dynamic> route, Route<dynamic>? previousRoute) {
    super.didRemove(route, previousRoute);
    _notifyPage(route);
  }

  /// Registers a layout refresh for the end of a covering route's transition.
  void addRevealListener(ModalRoute<dynamic> route, VoidCallback listener) {
    (_revealListeners[route] ??= {}).add(listener);
  }

  /// Stops reporting completed reveals to a disposed navigation view.
  void removeRevealListener(ModalRoute<dynamic> route, VoidCallback listener) {
    final listeners = _revealListeners[route];
    listeners?.remove(listener);
    if (listeners?.isEmpty ?? false) _revealListeners.remove(route);
  }

  @override
  void didPop(Route<dynamic> route, Route<dynamic>? previousRoute) {
    super.didPop(route, previousRoute);
    _notifyPage(route);
    if (route is! TransitionRoute<dynamic> ||
        previousRoute is! ModalRoute<dynamic>) {
      return;
    }
    // Capture this while the sheet still owns its retention. Its completion
    // also releases that retention, before some reveal callbacks run.
    if (route is PopupRoute &&
        BottomUpPageRoute.hasRetainedControls(previousRoute)) {
      return;
    }
    route.completed.then((_) {
      if (!previousRoute.isCurrent) return;
      final listeners = List<VoidCallback>.of(
        _revealListeners[previousRoute] ?? const {},
      );
      for (final listener in listeners) {
        if (_revealListeners[previousRoute]?.contains(listener) ?? false) {
          listener();
        }
      }
    });
  }
}

class _NestedAppRouteObserver extends NavigatorObserver {
  _NestedAppRouteObserver(this.delegate);

  final AppRouteObserver delegate;

  @override
  void didPush(Route<dynamic> route, Route<dynamic>? previousRoute) =>
      delegate.didPush(route, previousRoute);

  @override
  void didPop(Route<dynamic> route, Route<dynamic>? previousRoute) =>
      delegate.didPop(route, previousRoute);

  @override
  void didReplace({Route<dynamic>? newRoute, Route<dynamic>? oldRoute}) =>
      delegate.didReplace(newRoute: newRoute, oldRoute: oldRoute);

  @override
  void didRemove(Route<dynamic> route, Route<dynamic>? previousRoute) =>
      delegate.didRemove(route, previousRoute);
}
