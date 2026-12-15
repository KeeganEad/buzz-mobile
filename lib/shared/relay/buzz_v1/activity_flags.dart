import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// The one-time steps that have run for one saved list: moving mutes and
/// the carryover from NIP-RS, then the heal. Each runs once per
/// installation; running one again would carry or heal stale unreads.
@immutable
class ActivityFlags {
  const ActivityFlags({
    this.mutesMoved = false,
    this.carried = false,
    this.healed = false,
  });

  /// Mutes went to the relay as `set_state`, the carryover's first step.
  final bool mutesMoved;

  /// The one-time carryover from NIP-RS has settled on this installation.
  final bool carried;

  /// The one-time heal has a known outcome for every mark it sent.
  final bool healed;

  bool get any => mutesMoved || carried || healed;

  ActivityFlags merge(ActivityFlags other) => ActivityFlags(
    mutesMoved: mutesMoved || other.mutesMoved,
    carried: carried || other.carried,
    healed: healed || other.healed,
  );

  List<String> get _names => [
    if (mutesMoved) 'mutesMoved',
    if (carried) 'carried',
    if (healed) 'healed',
  ];

  @override
  bool operator ==(Object other) =>
      other is ActivityFlags &&
      other.mutesMoved == mutesMoved &&
      other.carried == carried &&
      other.healed == healed;

  @override
  int get hashCode => Object.hash(mutesMoved, carried, healed);
}

/// Where one saved list's [ActivityFlags] survive restarts: apart from the
/// list itself, which lives in the caches directory, where the OS, "Clear
/// cache", a corrupt file or a schema change can remove it while the
/// NIP-RS journal stays.
abstract interface class ActivityFlagStorage {
  /// The list's [activityStorageKey]: names the flags, so a settled
  /// carryover is known across the stores one process builds over them.
  String get scope;

  /// The saved flags, none set when nothing was saved yet. Null when they
  /// can't be read: unknown, which runs neither step, rather than a first
  /// start.
  ActivityFlags? load();

  void save(ActivityFlags flags);
}

/// [ActivityFlags] in the app's preferences, beside the NIP-RS journal.
class PrefsActivityFlagStorage implements ActivityFlagStorage {
  PrefsActivityFlagStorage(this._prefs, this.scope);

  final SharedPreferences _prefs;

  @override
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
        healed: names.contains('healed'),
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
