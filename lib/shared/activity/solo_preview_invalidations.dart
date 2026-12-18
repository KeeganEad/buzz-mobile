import 'dart:async';

import 'package:hooks_riverpod/hooks_riverpod.dart';

import '../relay/relay_provider.dart';

/// Activity does not resolve edits. Remember only IDs whose feed text may
/// have changed, even if the notice came before Activity opened. No observer
/// or per-message subscription is needed.
final soloPreviewInvalidationsProvider =
    NotifierProvider<SoloPreviewInvalidations, int>(
      SoloPreviewInvalidations.new,
    );

class SoloPreviewInvalidations extends Notifier<int> {
  static const _limit = 4096;
  final _ids = <String>{};
  bool _overflow = false;
  Object? _pending;

  @override
  int build() {
    ref.watch(myPubkeyProvider);
    ref.watch(relayConfigProvider.select((config) => config.baseUrl));
    _ids.clear();
    _overflow = false;
    _pending = null;
    return 0;
  }

  bool contains(String id) => _overflow || _ids.contains(id.toLowerCase());

  void add(Iterable<String> targets) {
    if (_overflow) return;
    var changed = false;
    for (final target in targets) {
      if (!_ids.add(target.toLowerCase())) continue;
      changed = true;
      if (_ids.length > _limit) {
        // Fail closed rather than restoring stale text on eviction.
        _overflow = true;
        _ids.clear();
        break;
      }
    }
    if (!changed || _pending != null) return;
    final token = _pending = Object();
    scheduleMicrotask(() {
      if (!ref.mounted || _pending != token) return;
      _pending = null;
      state++;
    });
  }
}
