import 'dart:async';

import 'package:hooks_riverpod/hooks_riverpod.dart';

/// Read-only lookup over the channel list's existing participation set.
/// No copy or separate history. One refresh per batch of new threads.
final threadParticipationProvider = Provider((ref) {
  return ThreadParticipation(() {
    if (ref.mounted) ref.notifyListeners();
  });
});

class ThreadParticipation {
  ThreadParticipation(this._notify);

  final void Function() _notify;
  String? _viewer;
  Set<String> _roots = const {};
  int _count = 0;
  bool _pending = false;

  bool contains(String? viewer, String id) =>
      viewer != null && viewer.toLowerCase() == _viewer && _roots.contains(id);

  void publish(String viewer, Set<String> roots) {
    if (identical(roots, _roots) && roots.length == _count) return;
    _viewer = viewer;
    _roots = roots;
    _count = roots.length;
    if (_pending) return;
    _pending = true;
    scheduleMicrotask(() {
      _pending = false;
      _notify();
    });
  }
}
