import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../theme/theme_provider.dart' show savedPrefsProvider;
import 'activity_flags.dart';

/// The controls and the explicit reader share one writer per account and relay.
/// Its lifetime includes switches away from a community during a save.
final activityMuteEditsProvider = Provider.family<ActivityMuteEdits, String>((
  ref,
  key,
) {
  final prefs = ref.read(savedPrefsProvider);
  final flags = PrefsActivityFlagStorage(prefs, key).load();
  final edits = ActivityMuteEdits(prefs, key);
  // An edit can reach disk before the first plan save. Keep recording
  // opposite taps even before the reader reconnects to rebuild that plan.
  edits.active =
      edits.hasWork ||
      (flags != null && (flags.carried || flags.journal.containsKey('plan')));
  return edits;
});

class ActivityMuteEdits extends ChangeNotifier {
  ActivityMuteEdits(this._prefs, String scope)
    : _key = 'buzz-v1-mute-edits.v1:$scope' {
    final saved = _prefs.get(_key);
    if (saved == null) return;
    if (saved is! List) {
      debugPrint('buzz_v1 mute edits: ${saved.runtimeType}');
      return;
    }
    for (final entryValue in saved) {
      try {
        final raw = entryValue as String;
        if (raw.startsWith(_cutoffKey)) {
          cutoff = List<String>.from(
            jsonDecode(raw.substring(_cutoffKey.length)) as List,
          );
          continue;
        }
        final entry = Map<String, bool>.from(
          jsonDecode(raw) as Map,
        ).entries.single;
        _pending.add(entry);
      } on Object catch (error) {
        debugPrint('buzz_v1 skipped mute edit: ${error.runtimeType}');
      }
    }
  }

  final SharedPreferences _prefs;
  final String _key;
  final _pending = <MapEntry<String, bool>>[];
  // Until the first plan save succeeds, persist the frozen IDs in the
  // same preference write as each later edit. The journal wins once saved.
  static const _cutoffKey = 'cutoff:';
  List<String>? cutoff;
  bool active = false;
  // Removing the final edit still leaves a write owed across community switches.
  int _revision = 0;
  int _saved = 0;
  bool get hasWork => _pending.isNotEmpty || _saved != _revision;
  Future<bool> _writes = Future.value(true);

  void record(String id, bool muted) {
    if (!active) return;
    _pending.add(MapEntry(id, muted));
    unawaited(_save());
    notifyListeners();
  }

  Future<bool> _save() {
    final revision = ++_revision;
    final snapshot = [
      if (cutoff != null) _cutoffKey + jsonEncode(cutoff),
      for (final e in _pending) jsonEncode({e.key: e.value}),
    ];
    return _writes = _writes.then((_) async {
      try {
        if (!await _prefs.setStringList(_key, snapshot)) return false;
        _saved = revision;
        return true;
      } on Object {
        return false;
      }
    });
  }

  Future<MapEntry<String, bool>?> firstSaved() async {
    while (_saved != _revision) {
      if (!await _writes && !await _save()) return null;
    }
    return _pending.firstOrNull;
  }

  Future<bool> acknowledge(MapEntry<String, bool> edit) async {
    // Repeated callbacks retry the save, never remove the following edit.
    if (_pending.isNotEmpty && identical(_pending.first, edit)) {
      _pending.removeAt(0);
    }
    return _save();
  }
}
