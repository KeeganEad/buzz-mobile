import 'dart:async';

import 'package:hooks_riverpod/hooks_riverpod.dart';

import '../relay/relay.dart';

void invalidateSoloHistory(Ref ref, Iterable<NostrEvent> events) {
  // Match live delivery conservatively without resolving edit authority here.
  var budget = 4096;
  final changed = <String>{};
  for (final event in events) {
    if (--budget < 0) {
      ref.read(soloPreviewInvalidationsProvider.notifier).invalidateAll();
      return;
    }
    if (event.kind != EventKind.streamMessageEdit &&
        event.kind != EventKind.deletion &&
        event.kind != EventKind.nip29DeleteEvent) {
      continue;
    }
    for (final tag in event.tags) {
      if (--budget < 0) {
        ref.read(soloPreviewInvalidationsProvider.notifier).invalidateAll();
        return;
      }
      if (tag.length > 1 && tag.first == 'e') changed.add(tag[1]);
    }
  }
  if (changed.isNotEmpty) {
    ref.read(soloPreviewInvalidationsProvider.notifier).add(changed);
  }
}

/// Activity does not resolve edits. Remember only IDs whose feed text may
/// have changed, even if the notice came before Activity opened. No observer
/// or per-message subscription is needed.
final soloPreviewInvalidationsProvider =
    NotifierProvider<SoloPreviewInvalidations, int>(
      SoloPreviewInvalidations.new,
    );

class SoloPreviewInvalidations extends Notifier<int> {
  static const _limit = 4096;
  final _ids = <String, int>{};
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

  bool contains(String id) => _overflow || _ids.containsKey(id.toLowerCase());

  // A corrected snapshot supersedes earlier notices for this message only.
  int revision(String id) => _overflow ? -1 : _ids[id.toLowerCase()] ?? 0;

  void invalidateAll() {
    if (_overflow) return;
    _overflow = true;
    _ids.clear();
    _notify();
  }

  void add(Iterable<String> targets) {
    if (_overflow) return;
    var changed = false;
    for (final target in targets) {
      final id = target.toLowerCase();
      _ids[id] = (_ids[id] ?? 0) + 1;
      changed = true;
      if (_ids.length > _limit) {
        // Fail closed rather than restoring stale text on eviction.
        _overflow = true;
        _ids.clear();
        break;
      }
    }
    if (changed) _notify();
  }

  void _notify() {
    if (_pending != null) return;
    final token = _pending = Object();
    scheduleMicrotask(() {
      if (!ref.mounted || _pending != token) return;
      _pending = null;
      state++;
    });
  }
}
