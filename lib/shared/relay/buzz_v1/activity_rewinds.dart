import 'dart:convert';

import 'package:sqlite3/sqlite3.dart';

import 'activity_api.dart';

/// A local admission condition. Only an ordinary mark_through ever reaches
/// the saved queue or the wire.
class ReadAfterRewind extends ReadIntent {
  const ReadAfterRewind(super.channelId, super.messageId, {super.rootId})
    : super.markThrough();
}

/// A precise read cannot undo a relay rewind. Remember the affected scope
/// even after the write settles and the local message override disappears.
/// Run in queue order inside the same transaction as the corresponding edit.
bool admitAfterRewind(Database db, ReadIntent action) {
  if (action.type != ReadIntentType.markThrough &&
      action.type != ReadIntentType.markUnread) {
    return true;
  }
  final key = 'rewind:${jsonEncode([action.channelId, action.rootId])}';
  if (action.type == ReadIntentType.markUnread) {
    if (action.messageId != null) {
      db.execute("INSERT OR IGNORE INTO metadata VALUES (?, '1')", [key]);
    }
    return true;
  }
  db.execute('DELETE FROM metadata WHERE key=?', [key]);
  return action is! ReadAfterRewind || db.updatedRows != 0;
}
