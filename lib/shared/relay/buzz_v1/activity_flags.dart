import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// The one-time steps that have run for one saved list: moving mutes, then
/// the carryover from NIP-RS. Each runs once per installation; running the
/// carryover again would carry stale unreads.
@immutable
class ActivityFlags {
  const ActivityFlags({this.mutesMoved = false, this.carried = false});

  /// Mutes went to the relay as `set_state`, the carryover's first step.
  final bool mutesMoved;

  /// The one-time carryover from NIP-RS has settled on this installation.
  final bool carried;

  ActivityFlags merge(ActivityFlags other) => ActivityFlags(
    mutesMoved: mutesMoved || other.mutesMoved,
    carried: carried || other.carried,
  );

  List<String> get _names => [
    if (mutesMoved) 'mutesMoved',
    if (carried) 'carried',
  ];

  @override
  bool operator ==(Object other) =>
      other is ActivityFlags &&
      other.mutesMoved == mutesMoved &&
      other.carried == carried;

  @override
  int get hashCode => Object.hash(mutesMoved, carried);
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

  void save(ActivityFlags flags);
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
      return ActivityFlags(
        mutesMoved: names.contains('mutesMoved'),
        carried: names.contains('carried'),
      );
    } on Object catch (error) {
      // Only the type is logged, never what the preference held.
      debugPrint('buzz_v1 activity flags unreadable: ${error.runtimeType}');
      return null;
    }
  }

  @override
  void save(ActivityFlags flags) => unawaited(
    _prefs
        .setStringList(_key, flags._names)
        .then<void>(
          (_) {},
          onError: (Object error) => debugPrint(
            'buzz_v1 activity flags failed to save: ${error.runtimeType}',
          ),
        ),
  );
}
