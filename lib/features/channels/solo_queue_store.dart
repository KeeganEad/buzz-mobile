import 'dart:async';
import 'dart:convert';
import 'message_content/markdown_link_mentions.dart';
import 'dart:isolate';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:uuid/uuid.dart';
import 'package:sqlite3/sqlite3.dart';
import '../../shared/crypto/nip44.dart';
import '../../shared/mentions/bound_mentions.dart';
import '../../shared/mentions/mention_bindings.dart';
import '../../shared/me/me_sync.dart';
import '../../shared/theme/theme_provider.dart';

bool hasQueueMention(String text) {
  for (var i = text.indexOf('@'); i >= 0; i = text.indexOf('@', i + 1)) {
    if (opensMentionAt(text, i)) return true;
  }
  return false;
}

typedef QueueRow = Map<String, dynamic>;

// Scheduling metadata only. Never promote a remembered recipient to a
// picked chip or use it to address a send.
typedef QueueMention = ({int start, int end, String pubkey});

List<QueueMention> queueMentions(QueueRow row) => [
  for (final item in row['reservedRanges'] as List? ?? const [])
    (start: item[0] as int, end: item[1] as int, pubkey: item[2] as String),
];

void saveQueueMentions(QueueRow row, List<QueueMention> ranges) {
  row['reservedRanges'] = [
    for (final m in ranges) [m.start, m.end, m.pubkey],
  ];
}

final _legacyCache = Expando<(String, Set<String>)>();
Set<String> _legacyPrefixes(String text) {
  final tokens = RegExp(
    r'@(\S+)',
  ).allMatches(text).where((m) => opensMentionAt(text, m.start)).toList();
  final excluded = mentionsInsideMarkdownLinks(text, [
    for (final m in tokens) (start: m.start, end: m.start + 1),
  ]);
  return {
    for (final (i, m) in tokens.indexed)
      if (!excluded.contains(i)) foldMentionLabel(m[1]!),
  };
}

List<Set<String>> _scanLegacy(List<String> texts) =>
    texts.map(_legacyPrefixes).toList();

Future<void> prepareQueueNames(List<QueueRow> sources) async {
  final work = <(QueueRow, String)>[];
  for (final row in sources) {
    if (row['reservedRanges'] != null ||
        (row['mentions'] as List? ?? const []).isEmpty) {
      continue;
    }
    final text = (row['editText'] ?? row['text']) as String;
    if (_legacyCache[row]?.$1 == text) continue;
    if (!hasQueueMention(text)) {
      _legacyCache[row] = (text, <String>{});
    } else {
      work.add((row, text));
    }
  }
  if (work.isEmpty) return;
  final results = await compute(_scanLegacy, [
    for (final entry in work) entry.$2,
  ]);
  for (final (i, entry) in work.indexed) {
    _legacyCache[entry.$1] = (entry.$2, results[i]);
  }
}

// Keep the original spelling as scheduling evidence across select-all edits.
// These labels never become bindings or delivery addresses.
void rememberQueueNames(QueueRow row, Iterable<QueueRow> sources) {
  final labels = <String, dynamic>{
    ...?row['queueLabels'] as Map<String, dynamic>?,
  };
  final groups = <List<Object>>[];
  for (final source in sources) {
    final text = (source['editText'] ?? source['text']) as String;
    // Main saved delivery keys but no offsets. Use the first token of
    // each possible name only as ordering evidence for those keys.
    if (source['reservedRanges'] == null && !identical(row, source)) {
      final keys = (source['mentions'] as List? ?? const []).cast<String>();
      if (keys.isNotEmpty) {
        final cached = _legacyCache[source];
        if (cached == null || cached.$1 != text) {
          throw StateError('Queue source changed while reading names.');
        }
        final prefixes = cached.$2;
        if (prefixes.isNotEmpty) groups.add([prefixes.toList(), keys.toList()]);
      }
    }
    for (final m in queueMentions(source)) {
      if (m.start >= 0 &&
          m.end <= text.length &&
          m.end > m.start + 1 &&
          text[m.start] == '@') {
        labels[m.pubkey] = text.substring(m.start + 1, m.end);
      }
    }
  }
  if (groups.isNotEmpty) row['legacySources'] = groups;
  if (labels.isNotEmpty) row['queueLabels'] = labels;
}

void moveQueueMentions(
  QueueRow row,
  String text,
  TextSelection before,
  TextSelection after,
  List<TextRange> cuts,
) {
  final old = row['text'] as String;
  final ranges = queueMentions(row);
  if (ranges.isEmpty) return;
  rememberQueueNames(row, [row]);
  if (cuts.isNotEmpty) {
    var i = 0, shift = 0;
    final kept = <QueueMention>[];
    for (final m in ranges) {
      while (i < cuts.length && cuts[i].end <= m.start) {
        shift += cuts[i].end - cuts[i].start;
        i++;
      }
      if (i < cuts.length && cuts[i].start < m.end) continue;
      kept.add((start: m.start - shift, end: m.end - shift, pubkey: m.pubkey));
    }
    saveQueueMentions(row, kept);
    return;
  }
  final moved = remapMentionRanges(
    [for (final m in ranges) (start: m.start, end: m.end)],
    replaced: editReplacedRange(
      old,
      text,
      oldSelection: before,
      newSelection: after,
    ),
    oldLength: old.length,
    newText: text,
  );
  // A common prefix may belong to a different, longer token after a
  // deletion. Chip boundaries are more permissive than typed mentions.
  final notifies = typedMentionFilter(text);
  saveQueueMentions(row, [
    for (final (i, r) in moved.indexed)
      if (r != null &&
          opensMentionAt(text, r.start) &&
          notifies(r.start, r.end))
        (start: r.start, end: r.end, pubkey: ranges[i].pubkey),
  ]);
}

final queueDatabasePath = Provider<String?>((ref) => null);
final queueDatabase = Provider<Database>((ref) {
  final path = ref.watch(queueDatabasePath);
  final db = _openQueueDatabase(path);
  ref.onDispose(db.close);
  db.execute(
    'CREATE TABLE IF NOT EXISTS queue_holds (scope TEXT PRIMARY KEY, slots TEXT NOT NULL)',
  );
  return db;
});

Database _openQueueDatabase(String? path) {
  final db = path == null ? sqlite3.openInMemory() : sqlite3.open(path);
  db.execute('PRAGMA busy_timeout=10000');
  db.execute('PRAGMA synchronous=FULL');
  db.execute(
    'CREATE TABLE IF NOT EXISTS queue_records (scope TEXT, id TEXT, chunks TEXT NOT NULL, PRIMARY KEY(scope,id))',
  );
  db.execute(
    'CREATE TABLE IF NOT EXISTS queue_order (scope TEXT PRIMARY KEY, ids TEXT NOT NULL)',
  );
  db.execute(
    'CREATE TABLE IF NOT EXISTS queue_holds (scope TEXT PRIMARY KEY, slots TEXT NOT NULL)',
  );
  return db;
}

final soloQueueStore = Provider.family<SoloQueueStore, String>((ref, scope) {
  final sync = ref.read(meSyncProvider);
  final store = SoloQueueStore(
    scope,
    ref.watch(savedPrefsProvider),
    () => sync.key,
    ref.watch(queueDatabasePath) == null ? ref.watch(queueDatabase) : null,
    path: ref.watch(queueDatabasePath),
  );
  ref.onDispose(store.dispose);
  return store;
});

abstract interface class SoloQueueView {
  bool holds(Set<String> keys);
  void restored();
  void retryNames();
}

class SoloQueueStore extends ChangeNotifier {
  SoloQueueStore(this.scope, this.prefs, this.key, this.db, {this.path}) {
    final location = path;
    final legacy = prefs.getString(oldKey);
    if (location == null) {
      _apply(_load(db!, scope, key, legacy));
    } else {
      ready = _restore(location, legacy);
      // A submitter also observes this failure when it awaits initialization.
      ready.catchError((Object _) {});
    }
  }
  bool _loading = false;
  int _writes = 0;
  bool get restoreFailed => _restoreFailed;
  bool get loading => _loading;
  bool get writing => _writes != 0 || _loading;
  final releaseListeners = <VoidCallback>{};
  void wakeOutbox() {
    if (writing || _disposed || _restoreFailed) return;
    for (final callback in releaseListeners.toList()) {
      callback();
    }
  }

  void retryNames() {
    for (final view in views.toList()) {
      view.retryNames();
    }
  }

  Future<bool> readyForOrderedOutbox([
    Set<String> keys = const {},
    Future<bool> Function(QueueRow, Set<String>)? unrelated,
    Set<String>? Function(QueueRow)? resolveText,
  ]) async {
    if (writing || _restoreFailed) return false;
    if (keys.isEmpty) return rows.isEmpty && editing == null;
    if (views.any((view) => view.holds(keys))) return false;
    if (views.isNotEmpty && resolveText == null) return true;
    final revision = _revision;
    for (final row in [...rows, ?editing]) {
      // A preview can be interrupted after the new text or toolbar is
      // durable but before its derived recipient list has been replaced.
      final interrupted = row['resolving'] == true;
      final current = row['reserved'] as List?;
      final bindings = row['bindings'] as List? ?? const [];
      final text = row['text'] as String;
      if (resolveText != null &&
          hasQueueMention(text) &&
          (interrupted || identical(row, editing) || row['held'] == true)) {
        final effective = resolveText(row);
        if (effective == null || effective.any(keys.contains)) return false;
        continue;
      }
      // Mounted views already checked non-edit reservations and activity.
      if (views.isNotEmpty) continue;
      final opening =
          interrupted &&
          bindings.any((b) {
            final start = b['start'] as int;
            return start >= 0 &&
                start < text.length &&
                text.substring(0, start).trim().isEmpty &&
                text[start] == '@';
          });
      final targets = interrupted
          ? <String>{
              if (!opening)
                ...(row['editToolbar'] as List? ??
                        row['implicit'] as List? ??
                        [row['agent']])
                    .whereType<String>(),
              for (final binding in bindings) binding['pubkey'] as String,
              for (final range in queueMentions(row)) range.pubkey,
            }
          : current?.cast<String>().toSet() ??
                <String>{
                  for (final field in ['agents', 'mentions', 'implicit'])
                    ...(row[field] as List? ?? const []).whereType<String>(),
                  ?row['agent'] as String?,
                  for (final range in queueMentions(row)) range.pubkey,
                };
      if ((!interrupted && current == null && targets.isEmpty) ||
          targets.any(keys.contains)) {
        return false;
      }
      if (!hasQueueMention(text)) continue;
      final incomplete =
          interrupted ||
          row['incompleteRoster'] == true ||
          ((identical(row, editing) || row['held'] == true) &&
              row['possibleNames'] == null &&
              row['incompleteRoster'] == null);
      final possible = incomplete && hasQueueMention(row['text'] as String)
          ? keys
          : (row['possibleNames'] as List? ?? const [])
                .whereType<String>()
                .toSet()
                .intersection(keys);
      if (possible.isNotEmpty &&
          (unrelated == null ||
              !await unrelated(row, possible) ||
              revision != _revision ||
              writing ||
              _restoreFailed ||
              views.isNotEmpty)) {
        return false;
      }
    }
    return true;
  }

  Future<void> ready = Future.value();
  bool _disposed = false;
  @override
  void dispose() {
    _disposed = true;
    releaseListeners.clear();
    super.dispose();
  }

  bool _restoreFailed = false;
  Future<void> ensureReady() {
    if (_restoreFailed && path != null && !_disposed) {
      _restoreFailed = false;
      ready = _restore(path!, prefs.getString(oldKey));
    }
    return ready;
  }

  Future<void> _restore(String location, String? legacy) async {
    _loading = true;
    try {
      final data = await _loadOnDisk(location, scope, key(), legacy);
      _apply(data);
      error = null;
      for (final view in views.toList()) {
        view.restored();
      }
      changed();
    } catch (_) {
      _restoreFailed = true;
      error = 'Couldn’t load queued follow-ups. Try again.';
      changed();
      rethrow;
    } finally {
      _loading = false;
      if (!_restoreFailed) {
        wakeOutbox();
      } else if (!_disposed) {
        for (final callback in releaseListeners.toList()) {
          callback();
        }
      }
    }
  }

  void _apply(_QueueData data) {
    rows.addAll(data.rows);
    editing = data.editing;
    records.addAll(data.records);
    committedDraftIds = _draftIds();
  }

  // Live rows include optimistic submissions. Only the restored or last
  // successfully committed snapshot can take ownership from a draft.
  Set<String> committedDraftIds = const {};
  Set<String> _draftIds() {
    return {
      for (final row in [...rows, ?editing])
        if (row['draftId'] case final String id) id,
    };
  }

  final String? path;
  final Database? db;
  final String scope;
  final SharedPreferences prefs;
  final Uint8List Function() key;
  String get oldKey => 'solo-follow-ups.v1.$scope';
  final rows = <QueueRow>[];
  bool preparingEdit = false;
  final replacements = Map<QueueRow, QueueRow>.identity();
  final submitting = Set<QueueRow>.identity();
  final views = <SoloQueueView>[];
  QueueRow? editing, delivering;
  String? error;
  QueueRow? _failedEdit;
  String? _editMessage;

  void failEdit(QueueRow row, String message) {
    if (!identical(editing, row)) return;
    _failedEdit = row;
    error = _editMessage = message;
    changed();
  }

  void finishEdit(QueueRow row) {
    if (!identical(_failedEdit, row)) return;
    if (error == _editMessage) error = null;
    _failedEdit = null;
    _editMessage = null;
  }

  final records = <String, String>{};
  Future<void> pending = Future.value();
  int _revision = 0;
  int get revision => _revision;
  void changed() {
    _revision++;
    if (!_disposed) {
      notifyListeners();
      wakeOutbox();
    }
  }

  Future<void>? removing;

  Future<void> cancelRow(QueueRow row) async {
    if (removing != null ||
        submitting.contains(row) ||
        (!rows.contains(row) && !identical(row, editing))) {
      return;
    }
    // Keep the reservation visible until the index update succeeds. Later
    // snapshots must see either the committed deletion or the original row.
    final operation = save(omit: row);
    submitting.add(row);
    removing = operation.catchError((Object _) {});
    changed();
    try {
      await operation;
      finishEdit(row);
      // The editor can receive more input during the index write. Its
      // deferred save must still see the new text after the barrier opens.
      if (identical(row, editing) && (row['text'] as String).trim().isEmpty) {
        editing = null;
      }
      final index = rows.indexOf(row);
      if (index >= 0) {
        final slot = editing?['position'] as int?;
        if (slot != null && index < slot) editing!['position'] = slot - 1;
        rows.removeAt(index);
      }
    } catch (_) {
      const message = 'Couldn’t remove queued message. Try again.';
      if (identical(row, editing)) {
        failEdit(row, message);
      } else {
        error = message;
      }
    } finally {
      submitting.remove(row);
      removing = null;
      changed();
    }
  }

  Future<void> save({QueueRow? submission, QueueRow? omit}) {
    _revision++;
    final barrier = removing;
    if (barrier != null) {
      return barrier.then((_) => save(submission: submission));
    }
    // Main copies unknown row fields into its appended editor. Persist a
    // random identity so its original slot survives unrelated deletions.
    final seen = <String>{};
    for (final row in rows) {
      if (row['queueId'] == null || !seen.add(row['queueId'] as String)) {
        row['queueId'] = const Uuid().v4();
        seen.add(row['queueId'] as String);
      }
    }
    // A later save (for example Cancel) may snapshot an optimistic send.
    // Online messages have no draft ID. Their unique queueId and frozen
    // content identify the exact record their own write must commit.
    final ids = <String>{};
    final fallbacks = Map<String, String>.identity();
    final online = Set<String>.identity();
    final provisional = Map<String, String>.identity();
    ({String json, bool held}) encode(QueueRow row, {bool edit = false}) {
      final json = jsonEncode({if (edit) 'edit': true, 'row': row});
      final prior = replacements[row];
      if (!identical(row, submission) && prior != null) {
        fallbacks[json] = jsonEncode({
          'edit': true,
          'row': {...prior, 'position': rows.indexOf(row)},
        });
      }
      if (row['draftId'] case final String id) {
        ids.add(id);
        if (!identical(row, submission) &&
            submitting.contains(row) &&
            !committedDraftIds.contains(id)) {
          provisional[json] = id;
        }
      } else if (!identical(row, submission) && submitting.contains(row)) {
        online.add(json);
      }
      return (
        json: json,
        held: edit ? row['position'] != null : row['held'] == true,
      );
    }

    final snapshot = [
      for (final row in rows)
        if (!identical(row, omit)) encode(row),
    ];
    if (editing case final editor? when !identical(editor, omit)) {
      var position = editor['position'] as int? ?? rows.length;
      if (omit != null && rows.indexOf(omit) < position) position--;
      snapshot.insert(
        position.clamp(0, snapshot.length),
        encode(
          omit == null ? editor : {...editor, 'position': position},
          edit: true,
        ),
      );
    }
    final operation = pending.then((_) {
      // A queued cancellation can snapshot a replacement before its
      // transaction succeeds. Preserve the editor at the surviving slot.
      if (fallbacks.isNotEmpty) {
        for (final (i, entry) in snapshot.indexed) {
          final fallback = fallbacks[entry.json];
          if (fallback != null && !records.containsKey(entry.json)) {
            snapshot[i] = (json: fallback, held: true);
          }
        }
      }
      if (online.isNotEmpty) {
        snapshot.removeWhere(
          (entry) =>
              online.contains(entry.json) && !records.containsKey(entry.json),
        );
      }
      if (provisional.isNotEmpty) {
        snapshot.removeWhere((entry) {
          final id = provisional[entry.json];
          if (id == null || committedDraftIds.contains(id)) return false;
          ids.remove(id);
          return true;
        });
      }
      return _write(snapshot, ids);
    });
    _writes++;
    pending = operation.catchError((Object _) {}).whenComplete(() {
      _writes--;
      if (_writes == 0) scheduleMicrotask(wakeOutbox);
    });
    return operation;
  }

  Future<void> _write(
    List<({String json, bool held})> snapshot,
    Set<String> ids,
  ) async {
    final location = path;
    final next = location == null
        ? _commit(db!, scope, key(), snapshot, records)
        : await _commitOnDisk(location, scope, key(), snapshot, records);
    committedDraftIds = ids;
    records
      ..clear()
      ..addAll(next);
    if (prefs.containsKey(oldKey)) await prefs.remove(oldKey);
  }
}

Future<Map<String, String>> _commitOnDisk(
  String path,
  String scope,
  Uint8List key,
  List<({String json, bool held})> snapshot,
  Map<String, String> records,
) => Isolate.run(() {
  final db = sqlite3.open(path);
  try {
    db.execute('PRAGMA busy_timeout=10000');
    db.execute('PRAGMA synchronous=FULL');
    return _commit(db, scope, key, snapshot, records);
  } finally {
    db.close();
  }
});

Map<String, String> _commit(
  Database db,
  String scope,
  Uint8List key,
  List<({String json, bool held})> snapshot,
  Map<String, String> records,
) {
  final next = <String, String>{};
  final ids = <String>[];
  db.execute('BEGIN IMMEDIATE');
  try {
    // Old clients deliver everything in queue_order except an active edit.
    // Keep held record IDs out of that index in the same transaction.
    final slots = <List<Object>>[];
    for (final (position, entry) in snapshot.indexed) {
      final json = entry.json;
      var id = records[json] ?? next[json];
      if (id == null) {
        id = const Uuid().v4();
        final data = base64Encode(utf8.encode(json));
        final chunks = [
          for (var i = 0; i < data.length; i += 60000)
            nip44Encrypt(
              key,
              data.substring(i, (i + 60000).clamp(0, data.length)),
            ),
        ];
        db.execute('INSERT INTO queue_records(scope,id,chunks) VALUES(?,?,?)', [
          scope,
          id,
          jsonEncode(chunks),
        ]);
      }
      next[json] = id;
      if (entry.held) {
        slots.add([position, id]);
      } else {
        ids.add(id);
      }
    }
    // Keep the original visible order once. Older clients may remove
    // predecessors without updating the held positions.
    if (slots.isNotEmpty) {
      slots.first.add(ids);
      slots.first.add([
        for (final item in snapshot)
          if (!item.held) jsonDecode(item.json)['row']['queueId'],
      ]);
    }
    db.execute('INSERT OR REPLACE INTO queue_holds(scope,slots) VALUES(?,?)', [
      scope,
      jsonEncode(slots),
    ]);
    db.execute('INSERT OR REPLACE INTO queue_order(scope,ids) VALUES(?,?)', [
      scope,
      jsonEncode(ids),
    ]);
    final retained = next.values.toSet();
    for (final id in records.values.where((id) => !retained.contains(id))) {
      db.execute('DELETE FROM queue_records WHERE scope=? AND id=?', [
        scope,
        id,
      ]);
    }
    db.execute('COMMIT');
  } catch (_) {
    db.execute('ROLLBACK');
    rethrow;
  }
  return next;
}

typedef _QueueData = ({
  List<QueueRow> rows,
  QueueRow? editing,
  Map<String, String> records,
});
Future<_QueueData> _loadOnDisk(
  String path,
  String scope,
  Uint8List key,
  String? legacy,
) => Isolate.run(() {
  final db = _openQueueDatabase(path);
  try {
    db.execute('BEGIN');
    return _load(db, scope, () => key, legacy);
  } finally {
    db.close();
  }
});
_QueueData _load(
  Database db,
  String scope,
  Uint8List Function() key,
  String? legacy,
) {
  final rows = <QueueRow>[];
  QueueRow? editing;
  final records = <String, String>{};
  final index = db.select('SELECT ids FROM queue_order WHERE scope=?', [scope]);
  if (index.isNotEmpty) {
    final entries = {
      for (final record in db.select(
        'SELECT id,chunks FROM queue_records WHERE scope=?',
        [scope],
      ))
        record['id']: record['chunks'],
    };
    final ids = jsonDecode(index.single['ids'] as String) as List;
    final holds = db.select('SELECT slots FROM queue_holds WHERE scope=?', [
      scope,
    ]);
    int? missingPosition;
    final positionsByKey = <String, int>{};
    final positionsByRecord = <Object?, int>{};
    if (holds.isNotEmpty) {
      final slots = jsonDecode(holds.single['slots'] as String) as List;
      final original = slots.isNotEmpty && slots.first.length > 2
          ? slots.first[2] as List
          : null;
      // Older writers drain predecessors and append new entries. Match
      // surviving occurrences from the right, preserving relative order.
      final surviving = <int>{};
      if (original != null) {
        final positions = <Object?, List<int>>{};
        for (final (i, id) in original.indexed) {
          (positions[id] ??= []).add(i);
        }
        // Only the longest subsequence prefix can be surviving rows.
        // A new tail may reuse an earlier row's encrypted record ID.
        var start = 0, prefix = 0;
        for (final id in ids) {
          while (start < original.length && original[start] != id) {
            start++;
          }
          if (start == original.length) break;
          prefix++;
          start++;
        }
        var limit = original.length;
        for (final id in ids.take(prefix).toList().reversed) {
          final candidates = positions[id];
          if (candidates == null) continue;
          while (candidates.isNotEmpty && candidates.last >= limit) {
            candidates.removeLast();
          }
          if (candidates.isEmpty) continue;
          limit = candidates.removeLast();
          surviving.add(limit);
        }
      }
      if (original != null && surviving.length + 1 == original.length) {
        var gap = 0;
        while (surviving.contains(gap)) {
          gap++;
        }
        missingPosition = gap;
        for (final (i, slot) in slots.indexed) {
          if ((slot[0] as int) - i <= gap) {
            missingPosition = missingPosition! + 1;
          }
        }
      }
      if (slots.isNotEmpty && slots.first.length > 3) {
        final keys = slots.first[3] as List;
        var position = 0, hold = 0;
        for (final (i, key) in keys.indexed) {
          while (hold < slots.length && slots[hold][0] <= i + hold) {
            hold++;
            position++;
          }
          if (key is String) positionsByKey[key] = position;
          if (original != null && i < original.length) {
            positionsByRecord[original[i]] = position;
          }
          if (surviving.contains(i)) position++;
        }
      }
      var cursor = 0;
      var removed = 0;
      for (final (index, slot) in slots.indexed) {
        final position = slot[0] as int;
        while (original != null &&
            cursor < position - index &&
            cursor < original.length) {
          if (!surviving.contains(cursor++)) removed++;
        }
        ids.insert((position - removed).clamp(0, ids.length), slot[1]);
      }
    }
    for (final id in ids) {
      final chunks = jsonDecode(entries[id] as String) as List;
      final data = chunks.map((c) => nip44Decrypt(key(), c as String)).join();
      final json = utf8.decode(base64Decode(data));
      records[json] = id as String;
      final entry = jsonDecode(json);
      if (entry['edit'] == true) {
        // A downgrade can leave another edit in the visible index.
        // Recover the earlier editor in its original slot as a hold.
        if (editing != null) {
          final held = {...editing, 'held': true}..remove('editText');
          final slot = (held.remove('position') as int? ?? rows.length).clamp(
            0,
            rows.length,
          );
          rows.insert(slot, held);
        }
        final replacing = editing != null;
        editing = entry['row'] as QueueRow;
        if (!editing.containsKey('position')) {
          // Unpositioned legacy editors were appended on submission.
          editing['position'] =
              positionsByKey[editing['queueId']] ??
              positionsByRecord[id] ??
              (positionsByKey.isEmpty ? missingPosition : null) ??
              rows.length;
        } else if (replacing) {
          editing['position'] = rows.length;
        }
        if (editing.containsKey('position') && editing['position'] is int) {
          editing['position'] = (editing['position'] as int).clamp(
            0,
            rows.length,
          );
        }
      } else {
        rows.add(entry['row'] as QueueRow);
      }
    }
  } else if (legacy != null) {
    final data = jsonDecode(nip44Decrypt(key(), legacy));
    rows.addAll(
      ((data is List ? data : data['rows']) as List).cast<QueueRow>(),
    );
    editing = data is Map ? data['draft'] as QueueRow? : null;
    if (editing != null) editing['position'] ??= rows.length;
  }
  return (rows: rows, editing: editing, records: records);
}
