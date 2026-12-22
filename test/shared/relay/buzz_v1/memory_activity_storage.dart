import 'package:buzz/shared/relay/buzz_v1/activity_flags.dart';
import 'package:buzz/shared/relay/buzz_v1/activity_store.dart';

/// A saved list kept in memory, loaded as soon as asked, for tests that
/// don't exercise the file itself.
class MemoryActivityStorage implements ActivityStorage {
  MemoryActivityStorage([this.saved]);

  SavedActivity? saved;
  int saves = 0;
  Future<void>? saving;
  bool closed = false;

  /// What each save said changed, null for a whole list, oldest first.
  final changes = <ActivityChanges?>[];

  @override
  Future<SavedActivity?> load() async => closed ? null : saved;

  @override
  void save(SavedActivity value, {ActivityChanges? changes}) {
    if (closed) return;
    saved = value;
    saves++;
    this.changes.add(changes);
  }

  @override
  void clear() {
    if (!closed) saved = null;
  }

  @override
  void close() => closed = true;
}

/// One-time flags kept in memory, as preferences keep them: a store built
/// again over the same instance reads what the last one saved.
class MemoryActivityFlagStorage implements ActivityFlagStorage {
  MemoryActivityFlagStorage([this.flags = const ActivityFlags()]);

  /// Null reads as flags that can't be read.
  ActivityFlags? flags;
  int saves = 0;
  Future<void>? completing;
  Future<void>? saving;

  /// A write of flags this says true for fails: nothing is kept.
  bool Function(ActivityFlags value)? failSaves;

  @override
  ActivityFlags? load() => flags;

  @override
  Future<bool> save(ActivityFlags value) async {
    if (value.carried && completing != null) await completing;
    if (value.mutesMoved && saving != null) await saving;
    if (failSaves?.call(value) ?? false) return false;
    flags = value;
    saves++;
    return true;
  }
}
