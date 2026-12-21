import 'package:buzz/shared/relay/buzz_v1/activity_store.dart';

/// A saved list kept in memory, loaded as soon as asked, for tests that
/// don't exercise the file itself.
class MemoryActivityStorage implements ActivityStorage {
  MemoryActivityStorage([this.saved]);

  SavedActivity? saved;
  int saves = 0;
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
