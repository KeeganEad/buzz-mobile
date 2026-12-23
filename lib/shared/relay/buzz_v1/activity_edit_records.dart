import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart' show debugPrint;
import 'package:path/path.dart' as p;
import 'package:sqlite3/sqlite3.dart';

import 'activity_api.dart';
import 'activity_client.dart' show runBuzzV1OffIsolate;

typedef EditRecord = ({int id, ReadIntent action, bool pending});
typedef EditWindow = ({List<EditRecord> head, List<String>? cutoff, bool full});

File editFile(Directory root, String scope) => File(
  p.join(root.path, 'reads-${sha256.convert(utf8.encode(scope))}.sqlite'),
);

Future<void> removeEditFiles(Directory root, String scope) async {
  final path = editFile(root, scope).path;
  for (final suffix in ['', '-journal', '-wal', '-shm']) {
    try {
      await File('$path$suffix').delete();
    } on PathNotFoundException {
      // This account may never have queued an edit.
    }
  }
}

// Keep this isolate entry point separate from the provider and its listeners.
Future<EditWindow> updateEditRecords({
  required Directory root,
  required String scope,
  required List<String> legacy,
  required List<ReadIntent> append,
  required List<int> remove,
  required List<String>? cutoff,
  required int? automaticLimit,
  required bool restoring,
  int submittedThrough = 0,
  bool pendingMute = false,
  bool? support,
}) => runBuzzV1OffIsolate(() {
  final file = editFile(root, scope);
  file.parent.createSync(recursive: true);
  final db = sqlite3.open(file.path);
  try {
    db.execute('PRAGMA synchronous = FULL');
    db.execute('PRAGMA secure_delete = ON');
    db.execute('BEGIN IMMEDIATE');
    db.execute(
      'CREATE TABLE IF NOT EXISTS edits (id INTEGER PRIMARY KEY AUTOINCREMENT, action TEXT NOT NULL)',
    );
    db.execute(
      'CREATE TABLE IF NOT EXISTS metadata (key TEXT PRIMARY KEY, value TEXT NOT NULL)',
    );
    // The marker and its edit commit together. Older databases contain
    // only confirmed edits, including any imported from preferences.
    db.execute(
      'CREATE TABLE IF NOT EXISTS pending_mutes (id INTEGER PRIMARY KEY)',
    );
    if (support != null) {
      if (!support) {
        db.execute(
          'DELETE FROM edits WHERE id IN (SELECT id FROM pending_mutes)',
        );
      }
      db.execute('DELETE FROM pending_mutes');
    }
    final insert = db.prepare('INSERT INTO edits(action) VALUES (?)');
    var full = false;
    try {
      // The migration marker commits with the records. A crash before
      // preferences cleanup must never replay an already acknowledged edit.
      if (legacy.isNotEmpty &&
          db.select("SELECT 1 FROM metadata WHERE key='imported'").isEmpty) {
        for (final raw in legacy) {
          final cutoffRecord = raw.startsWith('cutoff:');
          final String value;
          try {
            if (cutoffRecord) {
              value = raw.substring(7);
              List<String>.from(jsonDecode(value) as List);
            } else if (raw.startsWith('mark:')) {
              value = raw.substring(5);
              _decode(value);
            } else {
              final entry = Map<String, bool>.from(
                jsonDecode(raw) as Map,
              ).entries.single;
              value = jsonEncode(
                ReadIntent.setState(entry.key, muted: entry.value).toWire(),
              );
            }
          } on Object catch (error) {
            debugPrint(
              'Skipping unreadable Activity edit: ${error.runtimeType}',
            );
            continue;
          }
          if (cutoffRecord) {
            db.execute("INSERT OR IGNORE INTO metadata VALUES ('cutoff', ?)", [
              value,
            ]);
          } else {
            insert.execute([value]);
          }
        }
        db.execute("INSERT INTO metadata VALUES ('imported','1')");
      }
      for (final id in remove) {
        db.execute('DELETE FROM edits WHERE id=?', [id]);
      }
      int? last;
      var room = append.length;
      if (automaticLimit != null) {
        // Admission already collapsed repeats inside this batch. Only its
        // first read can duplicate the last automatic edit saved on disk.
        final tail = db
            .select(
              'SELECT id, action FROM edits WHERE id = (SELECT max(id) FROM edits) '
              "AND id = (SELECT value FROM metadata WHERE key='automaticTail')",
            )
            .firstOrNull;
        if (tail != null &&
            (tail['id'] as int) > submittedThrough &&
            append.isNotEmpty &&
            append.first.type != ReadIntentType.markUnread &&
            tail['action'] == jsonEncode(append.first.toWire())) {
          append = append.sublist(1);
        }
        // Bound the index scan even with a much larger manual backlog.
        final count =
            db
                    .select(
                      'SELECT count(*) FROM (SELECT id FROM edits LIMIT ?)',
                      [automaticLimit],
                    )
                    .single
                    .values
                    .first
                as int;
        room = automaticLimit - count;
        full = room < append.length;
      }
      for (final action in append.take(room)) {
        insert.execute([jsonEncode(action.toWire())]);
        if (pendingMute) {
          db.execute('INSERT INTO pending_mutes VALUES (?)', [
            db.lastInsertRowId,
          ]);
        }
        last = db.lastInsertRowId;
      }
      if (last != null) {
        if (automaticLimit != null) {
          db.execute(
            "INSERT OR REPLACE INTO metadata VALUES ('automaticTail', ?)",
            [last.toString()],
          );
        } else {
          // Removing a manual edit later must not expose an older read.
          db.execute("DELETE FROM metadata WHERE key='automaticTail'");
        }
      }
      if (cutoff != null) {
        // Commit the boundary and retire only reads already superseded by
        // this snapshot. A later read can legitimately clear the carried flag.
        _retireEarlierReads(db, cutoff.toSet());
        db.execute("INSERT OR IGNORE INTO metadata VALUES ('cutoff', ?)", [
          jsonEncode(cutoff),
        ]);
      }
    } finally {
      insert.close();
    }
    final head = <EditRecord>[];
    var after = 0;
    while (head.length < activityMaxIntents) {
      final room = activityMaxIntents - head.length;
      final page = db.select(
        'SELECT edits.id,action,pending_mutes.id AS pending FROM edits '
        'LEFT JOIN pending_mutes USING(id) WHERE edits.id > ? ORDER BY edits.id LIMIT ?',
        [after, room],
      );

      for (final row in page) {
        after = row['id'] as int;
        final action = _readEdit(db, after, row['action']);
        if (action != null) {
          head.add((
            pending: row['pending'] != null,
            id: after,
            action: action,
          ));
        }
      }
      if (page.length < room) break;
    }
    // A valid frozen plan can be the only readable legacy record.
    // Keep it through restore until the writer drains its edits.
    if (head.isEmpty && remove.isNotEmpty) {
      db.execute("DELETE FROM metadata WHERE key='cutoff'");
    }
    final frozen = restoring
        ? (db
                  .select("SELECT value FROM metadata WHERE key='cutoff'")
                  .firstOrNull?['value']
              as String?)
        : null;
    final plan = frozen == null
        ? null
        : List<String>.from(jsonDecode(frozen) as List);
    db.execute('COMMIT');
    return (head: head, cutoff: plan, full: full);
  } finally {
    db.close();
  }
});

// Retain unreadable bytes outside the active queue. Leaving an unknown
// action active would let an upgrade replay it after newer choices.
ReadIntent? _readEdit(Database db, int id, Object? raw) {
  try {
    return _decode(raw as String);
  } on Object catch (error) {
    if (error is! FormatException && error is! TypeError) rethrow;
    db.execute(
      'CREATE TABLE IF NOT EXISTS quarantined_edits (id INTEGER PRIMARY KEY, action BLOB NOT NULL, pending INTEGER NOT NULL)',
    );
    db.execute(
      'INSERT INTO quarantined_edits SELECT id,action,id IN (SELECT id FROM pending_mutes) FROM edits WHERE id=?',
      [id],
    );
    db.execute('DELETE FROM pending_mutes WHERE id=?', [id]);
    db.execute('DELETE FROM edits WHERE id=?', [id]);
    debugPrint('Quarantined unreadable Activity edit: ${error.runtimeType}');
    return null;
  }
}

void _retireEarlierReads(Database db, Set<String> scopes) {
  if (scopes.isEmpty) return;
  var after = 0;
  while (true) {
    final page = db.select(
      'SELECT id,action FROM edits WHERE id > ? ORDER BY id LIMIT ?',
      [after, activityMaxIntents],
    );
    for (final row in page) {
      after = row['id'] as int;
      final edit = _readEdit(db, after, row['action']);
      if (edit == null) continue;
      if (edit.type != ReadIntentType.markThrough) continue;
      final key = edit.rootId == null
          ? edit.channelId
          : '${edit.channelId}:${edit.rootId}';
      if (scopes.contains(key)) {
        db.execute('DELETE FROM edits WHERE id=?', [after]);
      }
    }
    if (page.length < activityMaxIntents) return;
  }
}

ReadIntent _decode(String raw) {
  final value = jsonDecode(raw) as Map;
  final target = value['target'] as Map;
  final id = target['channel_id'] as String;
  final root = target['root_id'] as String?;
  final message = value['message_id'] as String?;
  return switch (value['type']) {
    'mark_through' => ReadIntent.markThrough(id, message!, rootId: root),
    'mark_read' => ReadIntent.markRead(id, message!, rootId: root),
    'mark_unread' => ReadIntent.markUnread(
      id,
      rootId: root,
      messageId: message,
    ),
    'set_state' => ReadIntent.setState(
      id,
      muted: switch (value['state']) {
        'muted' => true,
        'default' => false,
        _ => throw const FormatException('Invalid mute state'),
      },
    ),
    _ => throw const FormatException('Invalid saved read action'),
  };
}
