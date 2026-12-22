import 'dart:convert';

import '../crypto/nip44.dart';
import 'me_groups.dart';
import 'me_sync.dart';
import 'me_journal.dart';

/// An accepted project name and stable ID, retained until confirmed or discarded.
class MeProjectCreation {
  /// Stable UUID reused across restarts and retries.
  final String id;

  /// Reviewed name retained before the first network dependency.
  final String name;

  /// Shared layouts have a separate journal. Never replay a legacy chat
  /// assignment as creation in the unified layout or vice versa.
  final bool shared;

  /// Build an intent; [complete] persists it before syncing.
  const MeProjectCreation(
    this.id,
    this.name, {
    this.channelId,
    this.shared = false,
  }) : assert(!shared || channelId == null);

  /// Existing Solo chat to place in this workspace in the same synced write.
  final String? channelId;

  /// Isolate private drafts by both account and community.
  static String storageKey(MeSync sync, {bool shared = false}) => shared
      ? 'shared-workspace-creation:${sync.community}:${sync.pubkey}'
      : 'me-project-creation:${sync.community}:${sync.pubkey}';

  /// Restore without requiring connectivity.
  static MeProjectCreation? pending(MeSync sync, {bool shared = false}) {
    final saved = sync.prefs?.getString(storageKey(sync, shared: shared));
    if (saved == null) return null;
    final value =
        jsonDecode(nip44Decrypt(sync.key, saved)) as Map<String, dynamic>;
    return MeProjectCreation(
      value['id'] as String,
      value['name'] as String,
      channelId: value['channelId'] as String?,
      shared: shared,
    );
  }

  void _checkScope(MeSync sync) {
    if (sync.disposed) {
      throw StateError('Your community changed. Open Solo again.');
    }
  }

  /// Persist before connectivity checks or relay reads, including while offline.
  Future<void> save(MeSync sync) async {
    _checkScope(sync);
    final previous = pending(sync, shared: shared);
    if (previous != null &&
        (previous.id != id ||
            previous.name != name ||
            previous.channelId != channelId)) {
      throw StateError(
        'Review your unfinished workspace before starting another.',
      );
    }
    if (sync.prefs == null ||
        !await sync.prefs!.setString(
          storageKey(sync, shared: shared),
          nip44Encrypt(
            sync.key,
            jsonEncode({'id': id, 'name': name, 'channelId': ?channelId}),
          ),
        )) {
      throw StateError(
        'Couldn’t save this workspace on your phone. Try again.',
      );
    }
    _checkScope(sync);
  }

  /// Compare before removing the reviewed intent. Existing projects are kept.
  Future<void> discard(MeSync sync) async {
    _checkScope(sync);
    final current = pending(sync, shared: shared);
    if (current?.id != id ||
        current?.name != name ||
        current?.channelId != channelId) {
      throw StateError('The unfinished workspace changed. Review it again.');
    }
    await clearMeJournal(
      sync.prefs!,
      storageKey(sync, shared: shared),
      sync.prefs!.getString(storageKey(sync, shared: shared))!,
      checkScope: () => _checkScope(sync),
    );
  }

  /// Retry using the same ID, preserving projects already confirmed on desktop.
  /// [mayFile] is asked again as the write is built; when it says no, this
  /// throws [MeFilingClosed] without writing.
  Future<void> complete(MeSync sync, {bool Function()? mayFile}) async {
    if (shared) throw StateError('Use the shared workspace layout.');
    if (mayFile?.call() == false) throw const MeFilingClosed();
    await save(sync);
    final record = sync.prefs!.getString(storageKey(sync, shared: shared))!;
    final head = await sync.head();
    final confirmed = head == null ? null : sync.decode(head);
    final exists =
        confirmed != null &&
        confirmed.groups.any((g) => g['id'] == id) &&
        (channelId == null || confirmed.assignments[channelId] == id);
    if (!exists || sync.prefs?.getString(sync.pendingKey) != null) {
      await sync.update(mayFile: mayFile, (current) {
        final groups = current.groups.any((g) => g['id'] == id)
            ? current
            : MeGroups(
                groups: [
                  ...current.groups,
                  {'id': id, 'name': name, 'defaultTemplateId': ''},
                ],
                assignments: current.assignments,
                channels: current.channels,
              );
        return channelId == null ? groups : groups.place(channelId!, group: id);
      });
    }
    await clearMeJournal(
      sync.prefs!,
      storageKey(sync, shared: shared),
      record,
      checkScope: () => _checkScope(sync),
    );
  }
}
