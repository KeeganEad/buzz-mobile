import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// The one-time steps that have run for one saved list: moving mutes, then
/// the carryover from NIP-RS. Each runs once per installation; running the
/// carryover again would carry stale unreads.
@immutable
class ActivityFlags {
  const ActivityFlags({
    this.mutesMoved = false,
    this.carried = false,
    this.progress,
  });

  /// Mutes went to the relay as `set_state`, the carryover's first step.
  final bool mutesMoved;

  /// The one-time carryover from NIP-RS has settled on this installation.
  final bool carried;

  /// Outstanding migration work. Completion retires this journal. Local mute
  /// edits have their own queue and can outlive the migration.
  final String? progress;
  Map<String, dynamic> get journal =>
      progress == null ? {} : jsonDecode(progress!) as Map<String, dynamic>;

  ActivityFlags merge(ActivityFlags other) => ActivityFlags(
    mutesMoved: mutesMoved || other.mutesMoved,
    carried: carried || other.carried,
    progress: carried || other.carried ? null : other.progress ?? progress,
  );

  List<String> get _names => [
    if (mutesMoved) 'mutesMoved',
    if (carried) 'carried',
    if (progress != null) 'migration.v1:$progress',
  ];

  @override
  bool operator ==(Object other) =>
      other is ActivityFlags &&
      other.mutesMoved == mutesMoved &&
      other.carried == carried &&
      other.progress == progress;

  @override
  int get hashCode => Object.hash(mutesMoved, carried, progress);
}

/// Where one saved list's [ActivityFlags] survive restarts: apart from the
/// list itself, which lives in the caches directory, where the OS, "Clear
/// cache", a corrupt file or a schema change can remove it while the
/// NIP-RS journal stays.
abstract interface class ActivityFlagStorage {
  /// The saved flags, none set when nothing was saved yet. Null when they
  /// can't be read: unknown, which runs neither step, rather than a first
  /// start. A name this build doesn't know is ignored.
  ActivityFlags? load();

  /// True once [flags] are written; false when the write failed, so the
  /// caller can try again rather than act as if they were saved.
  Future<bool> save(ActivityFlags flags);
}

/// [ActivityFlags] in the app's preferences, beside the NIP-RS journal.
class PrefsActivityFlagStorage implements ActivityFlagStorage {
  PrefsActivityFlagStorage(this._prefs, this.scope);

  final SharedPreferences _prefs;

  /// The list's [activityStorageKey], which names its flags.
  final String scope;

  String get _key => 'buzz-v1-activity-steps.v1:$scope';

  @override
  ActivityFlags? load() {
    try {
      final names = _prefs.getStringList(_key);
      if (names == null) return const ActivityFlags();
      final records = names.where((s) => s.startsWith('migration.v1:'));
      if (records.length > 1) return null;
      final progress = records.singleOrNull?.substring('migration.v1:'.length);
      if (progress != null) {
        final data = jsonDecode(progress) as Map<String, dynamic>;
        if (data.containsKey('carryState') && data['carryState'] is! bool) {
          return null;
        }
        for (final key in ['owned', 'plan']) {
          if (data.containsKey(key)) List<String>.from(data[key] as List);
        }
        for (final key in ['pending', 'known']) {
          if (data.containsKey(key)) Map<String, bool>.from(data[key] as Map);
        }
        if (names.contains('carried') && (data['plan'] as List).isNotEmpty) {
          return null;
        }
      }
      return ActivityFlags(
        mutesMoved: names.contains('mutesMoved'),
        carried: names.contains('carried'),
        progress: progress,
      );
    } on Object catch (error) {
      // Only the type is logged, never what the preference held.
      debugPrint('buzz_v1 activity flags unreadable: ${error.runtimeType}');
      return null;
    }
  }

  @override
  Future<bool> save(ActivityFlags flags) async {
    if (load() == null) return false;
    final previous = _prefs.getStringList(_key);
    final names = {
      ...flags._names,
      ...?previous?.where(
        (s) =>
            !s.startsWith('migration.v1:') &&
            s != 'carried' &&
            s != 'mutesMoved',
      ),
    }.toList();
    try {
      if (await _prefs.setStringList(_key, names)) return true;
      debugPrint('buzz_v1 activity flags failed to save');
    } on Object catch (error) {
      debugPrint('buzz_v1 activity flags failed to save: ${error.runtimeType}');
    }
    await _restore(previous);
    return false;
  }

  /// Puts back what a failed write left in the preferences' in-memory copy,
  /// which they update before writing: a store made again in this process
  /// must not read flags that were never saved.
  Future<void> _restore(List<String>? previous) async {
    try {
      if (previous == null) {
        await _prefs.remove(_key);
      } else {
        await _prefs.setStringList(_key, previous);
      }
    } on Object catch (error) {
      // The write fails again, but the in-memory copy is put back first.
      debugPrint('buzz_v1 activity flags not restored: ${error.runtimeType}');
    }
  }
}
