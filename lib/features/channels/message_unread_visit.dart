import 'package:flutter/widgets.dart';
import 'package:flutter_hooks/flutter_hooks.dart';

/// A long press can precede the first bottom dwell. Do not let that dwell
/// undo the action. The page's own sheet is part of the same visit.
final _lastUnread = Expando<Object>();

void noteMessageUnread(ModalRoute<dynamic>? route) {
  if (route != null) _lastUnread[route] = Object();
}

bool Function() useMarkedUnreadThisVisit(bool active) {
  final route = ModalRoute.of(useContext());
  Object? current() => route == null ? null : _lastUnread[route];
  final initial = useMemoized(current, [route, active]);
  return () => initial != current();
}
