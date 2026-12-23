import 'dart:async';
import 'dart:collection';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../outbox/text_outbox_store.dart' show outboxDirectoryLookupProvider;
import '../../theme/theme_provider.dart' show savedPrefsProvider;
import 'activity_api.dart';
import 'activity_edit_records.dart';

/// Called inside the community transition, before the identity can rejoin.
Future<void> removeReadQueue(Ref ref, String key) async {
  final directory = ref.read(outboxDirectoryLookupProvider);
  final provider = activityMuteEditsProvider(key);
  if (ref.exists(provider)) {
    final writer = ref.read(provider);
    writer._retired = true;
    ref.invalidate(provider);
    await writer._writing;
  }
  final root = await directory();
  if (root != null) await removeEditFiles(root, key);
}

/// One ordered writer per account and relay, surviving community switches.
final activityMuteEditsProvider = Provider.family<ActivityMuteEdits, String>((
  ref,
  key,
) {
  final prefs = ref.read(savedPrefsProvider);
  return ActivityMuteEdits(prefs, key, ref.read(outboxDirectoryLookupProvider));
});

typedef _Change = ({
  List<ReadIntent> append,
  List<int> remove,
  int submittedThrough,
  bool automatic,
  bool pendingMute,
  bool? support,
  List<String>? cutoff,
});

class ActivityMuteEdits extends ChangeNotifier {
  ActivityMuteEdits(this._prefs, this._scope, this._directory);
  final SharedPreferences _prefs;
  final String _scope;
  final Future<Directory?> Function() _directory;
  Directory? _resolvedDirectory;

  // A conservative starting point, not a measured disk or usage budget.
  // Manual actions and retries always keep their place.
  static const automaticLimit = 512;
  bool _retired = false;
  bool _reportedFull = false;
  int _unsaved = 0;
  void _reportFull() {
    if (_reportedFull) return;
    _reportedFull = true;
    debugPrint(
      'Activity queue full. Additional automatic reads stay on this phone.',
    );
  }

  List<String>? cutoff;

  // Serialize the snapshot between edits, before yielding to later actions.
  Future<bool> freeze(List<String> scopes) {
    cutoff = scopes;
    _pending.add((
      append: const <ReadIntent>[],
      remove: const <int>[],
      submittedThrough: 0,
      pendingMute: false,
      support: null,
      automatic: false,
      cutoff: scopes,
    ));
    return flush();
  }

  List<EditRecord>? _head;
  final _pending = Queue<_Change>();
  Future<bool>? _writing;
  bool get hasWork => _pending.isNotEmpty || _head?.isNotEmpty != false;

  void record(String id, bool muted, {bool pending = false}) {
    // A tap is an explicit choice even while history is loading.
    // The carryover still gates dispatch of every queued edit.
    _enqueue(
      append: [ReadIntent.setState(id, muted: muted)],
      pendingMute: pending,
    );
  }

  // Serialize the answer behind taps already being saved, even if the
  // directory is unavailable. Later taps cannot overtake this change.
  void resolveDiscovery(bool supported) {
    _enqueue(append: const [], support: supported);
  }

  void recordAutomaticMarks(List<ReadIntent> marks) => _marks(marks, true);
  void recordMarks(List<ReadIntent> marks) => _marks(marks, false);

  void _marks(List<ReadIntent> marks, bool automatic) {
    if (marks.isEmpty) return;
    for (final mark in marks) {
      if (mark.type == ReadIntentType.carryState ||
          mark.type == ReadIntentType.setState ||
          mark.type == ReadIntentType.carryUnread) {
        throw ArgumentError('Expected only read marks');
      }
    }
    // Bound admission even while the disk is slow or refusing writes.
    // SQLite checks again against records saved before this process started.
    if (automatic) {
      if (_reportedFull) return;
      final room = automaticLimit - _unsaved;
      // Collapse before admission too, while the writer is blocked on disk.
      final tail = _pending.lastOrNull;
      var previous = tail != null && tail.automatic ? tail.append.last : null;
      final kept = <ReadIntent>[];
      for (final mark in marks) {
        if (previous != null &&
            mark.type != ReadIntentType.markUnread &&
            mark.runtimeType == previous.runtimeType &&
            mark.type == previous.type &&
            mark.channelId == previous.channelId &&
            mark.rootId == previous.rootId &&
            mark.messageId == previous.messageId) {
          continue;
        }
        if (kept.length >= room) {
          _reportFull();
          break;
        }
        kept.add(mark);
        previous = mark;
      }
      if (kept.isEmpty) {
        // A duplicate can be the first visit since a failed disk write.
        if (_writing == null && _pending.isNotEmpty) unawaited(flush());
        return;
      }
      marks = kept;
    }
    _enqueue(append: List.of(marks), automatic: automatic);
  }

  void _enqueue({
    required List<ReadIntent> append,
    bool automatic = false,
    bool pendingMute = false,
    bool? support,
  }) {
    if (_retired) return;
    _unsaved += append.length;
    _pending.add((
      append: append,
      // Capture before a delayed acknowledgement can clear _submitted.
      // The relay may already have applied every read through this row.
      submittedThrough: _submitted?.isNotEmpty == true
          ? _head![_submitted!.length - 1].id
          : 0,
      remove: const <int>[],
      automatic: automatic,
      pendingMute: pendingMute,
      support: support,
      cutoff: null,
    ));
    unawaited(flush());
    notifyListeners();
  }

  Future<bool> flush() async {
    while (!_retired && (_head == null || _pending.isNotEmpty)) {
      final task = _writing ??= _write().whenComplete(() => _writing = null);
      if (!await task) return false;
    }
    return !_retired;
  }

  Future<bool> _write() async {
    try {
      final directory = _resolvedDirectory ??= await _directory();
      if (_retired || directory == null) return false;
      if (_head == null) {
        final prefix = 'buzz-v1-mute-edits.v1:$_scope';
        final keys = _prefs
            .getKeys()
            .where((k) => k == prefix || k.startsWith('$prefix/'))
            .toList();
        int page(String k) =>
            k == prefix ? 0 : int.parse(k.substring(prefix.length + 1));
        keys.sort((a, b) => page(a).compareTo(page(b)));
        final legacy = <String>[];
        for (final key in keys) {
          final saved = _prefs.get(key);
          if (saved is List) {
            legacy.addAll(saved.whereType<String>());
          } else {
            debugPrint(
              'Skipping unreadable Activity page: ${saved.runtimeType}',
            );
          }
        }
        final restored = await updateEditRecords(
          root: directory,
          scope: _scope,
          legacy: legacy,
          append: const [],
          remove: const [],
          cutoff: null,
          automaticLimit: null,
          restoring: true,
        );
        _head = restored.head;
        cutoff = restored.cutoff;
        for (final key in keys) {
          await _prefs.remove(key);
        }
      }
      while (!_retired && _pending.isNotEmpty) {
        final change = _pending.first;
        final result = await updateEditRecords(
          root: directory,
          scope: _scope,
          legacy: const [],
          append: change.append,
          remove: change.remove,
          submittedThrough: change.submittedThrough,
          cutoff: change.cutoff,
          automaticLimit: change.automatic ? automaticLimit : null,
          pendingMute: change.pendingMute,
          support: change.support,
          restoring: false,
        );
        _head = result.head;
        if (result.full) _reportFull();
        if (change.remove.isNotEmpty ||
            change.support == false ||
            change.cutoff != null) {
          _reportedFull = false;
        }
        _unsaved -= change.append.length;
        _pending.removeFirst();
      }
      return true;
    } on Object catch (error) {
      debugPrint('Activity queue save failed: ${error.runtimeType}');
      return false;
    }
  }

  Future<ReadIntent?> firstSaved() async =>
      await flush() ? _head!.firstOrNull?.action : null;

  List<ReadIntent>? _submitted;
  Future<List<ReadIntent>> savedBatch() async {
    if (!await flush()) return const [];
    final batch = <ReadIntent>[];
    final channels = <String>{};
    final exclusive = <String>{};
    for (final row in _head!) {
      if (row.pending) break;
      final edit = row.action;
      // Forward reads commute. An unread or mute must wait for earlier
      // outcomes in this channel and must itself settle before later reads.
      final barrier =
          edit.type == ReadIntentType.markUnread ||
          edit.type == ReadIntentType.setState;
      if (exclusive.contains(edit.channelId) ||
          (barrier && channels.contains(edit.channelId))) {
        break;
      }
      channels.add(edit.channelId);
      if (barrier) exclusive.add(edit.channelId);
      batch.add(edit);
    }
    _submitted = batch;
    return batch;
  }

  Future<bool> checkpointBatch(
    List<ReadIntent> batch,
    List<IntentOutcome> outcomes,
  ) {
    if (_retired ||
        !identical(batch, _submitted) ||
        batch.length != outcomes.length) {
      return Future.value(false);
    }
    _submitted = null;
    final ids = [
      for (var i = 0; i < batch.length; i++)
        if (outcomes[i] != IntentOutcome.unknown) _head![i].id,
    ];
    // Retain failed deletes ahead of later dispatch, including after a
    // binding switch. A stale response cannot acknowledge a newer batch.
    if (ids.isNotEmpty) {
      _pending.add((
        append: const <ReadIntent>[],
        remove: ids,
        submittedThrough: 0,
        pendingMute: false,
        support: null,
        automatic: false,
        cutoff: null,
      ));
    }
    return flush();
  }
}
